"""Entry point: argument parsing and app launch."""

from __future__ import annotations

import argparse
import sys

from .constants import LOG_FILE
from .logging_ import setup_logging


def main() -> None:
    parser = argparse.ArgumentParser(
        prog="sshfs-mountctl",
        description="SSHFS mount manager",
    )
    parser.add_argument(
        "--debug",
        action="store_true",
        help=f"enable debug logging to {LOG_FILE}",
    )
    parser.add_argument(
        "--enable",
        metavar="NAME",
        help="enable and start a mount by name",
    )
    parser.add_argument(
        "--disable",
        metavar="NAME",
        help="stop and disable a mount by name",
    )
    parser.add_argument(
        "--list",
        action="store_true",
        help="print all mounts with their status",
    )
    parser.add_argument(
        "--status",
        metavar="NAME",
        help="print status for a single mount",
    )
    parser.add_argument(
        "--list-groups",
        action="store_true",
        help="print all group names",
    )
    parser.add_argument(
        "--list-group",
        metavar="GROUP",
        help="print status for all mounts in a group",
    )
    parser.add_argument(
        "--enable-group",
        metavar="GROUP",
        help="enable and start all mounts in a group",
    )
    parser.add_argument(
        "--disable-group",
        metavar="GROUP",
        help="stop and disable all mounts in a group",
    )
    parser.add_argument(
        "--init",
        action="store_true",
        help="first-time setup: create directories, configure paths, write settings",
    )
    args = parser.parse_args()

    setup_logging(args.debug)

    if args.debug:
        print(f"[debug] logging to {LOG_FILE}", file=sys.stderr)

    # Refresh a stale ~/.bin watchdog on every run (--init does it itself).
    # CLI commands report it on stderr; the TUI shows a notification instead.
    cli_command = any(v for k, v in vars(args).items() if k != "debug")
    watchdog_updated = False
    if not args.init:
        watchdog_updated = _sync_watchdog(quiet=not cli_command)

    # Non-TUI paths
    if args.init:
        _cmd_init()
    elif args.enable:
        _cmd_enable(args.enable)
    elif args.disable:
        _cmd_disable(args.disable)
    elif args.list:
        _cmd_list()
    elif args.status:
        _cmd_status(args.status)
    elif args.list_groups:
        _cmd_list_groups()
    elif args.list_group:
        _cmd_list_group(args.list_group)
    elif args.enable_group:
        _cmd_enable_group(args.enable_group)
    elif args.disable_group:
        _cmd_disable_group(args.disable_group)
    else:
        from .app import SshfsMountCtl
        SshfsMountCtl(watchdog_updated=watchdog_updated).run()


def _sync_watchdog(quiet: bool = True) -> bool:
    """Refresh a stale ~/.bin watchdog. Returns True when it was replaced."""
    from .logging_ import logger
    from .system import sync_user_watchdog
    try:
        updated = sync_user_watchdog() == "updated"
    except OSError as exc:
        logger.debug("watchdog sync failed: %s", exc)
        print(f"warning: could not update the watchdog script: {exc}", file=sys.stderr)
        return False
    if updated and not quiet:
        print("note: watchdog script updated; already running mounts keep the old "
              "version until restarted", file=sys.stderr)
    return updated


def _cmd_init() -> None:
    import os
    import subprocess
    from pathlib import Path
    from .constants import (MOUNTS_DIR, SYSTEMD_DIR, UNIT_TEMPLATE, WATCHDOG_DST,
                            WATCHDOG_SYSTEM_DST, make_unit_template_content)
    from .system import SETTINGS_FILE, load_settings, reload_user_daemon, sync_user_watchdog

    ok   = lambda msg: print(f"  \033[32m✓\033[0m  {msg}")
    info = lambda msg: print(f"  \033[34m·\033[0m  {msg}")
    warn = lambda msg: print(f"  \033[33m!\033[0m  {msg}")

    print()
    print("sshfs-mountctl setup")
    print("====================")
    print()

    existing = load_settings()
    current_root = existing.get("MOUNT_ROOT", "/sshfs")
    current_link = existing.get("LOCAL_LINK_DIR", str(Path.home() / "Mounts"))

    print("Configure paths  (press Enter to accept the default)")
    print()
    print("  Mount root: where SSHFS mountpoints are created, one subfolder per mount.")
    print("  Kept outside your home directory so that shell startup and glob expansion")
    print("  never touch a stale mount — a hung FUSE mount inside ~ can freeze a new")
    print("  terminal for 10+ seconds while the kernel waits for it to time out.")
    print()
    mount_root = input(f"  Mount root      [{current_root}]: ").strip() or current_root
    link_dir   = input(f"  Symlink folder  [{current_link}]: ").strip() or current_link
    print()

    # User directories
    info("Creating user directories…")
    for d in (MOUNTS_DIR, SYSTEMD_DIR, Path(link_dir)):
        Path(d).mkdir(parents=True, exist_ok=True)
    ok(f"~/.config/sshfs-mounts, ~/.config/systemd/user, {link_dir}")

    # settings.conf
    info("Writing settings.conf…")
    SETTINGS_FILE.parent.mkdir(parents=True, exist_ok=True)
    SETTINGS_FILE.write_text(
        f'LOCAL_LINK_DIR="{link_dir}"\n'
        f'MOUNT_ROOT="{mount_root}"\n'
        f'NOTIFICATIONS_ENABLED={existing.get("NOTIFICATIONS_ENABLED", "0")}\n'
    )
    ok(str(SETTINGS_FILE))

    # Systemd unit template + watchdog — only in ~ if not a system install
    if not WATCHDOG_SYSTEM_DST.exists():
        info("Writing systemd unit template…")
        UNIT_TEMPLATE.write_text(make_unit_template_content())
        ok(str(UNIT_TEMPLATE))

        info("Installing watchdog script…")
        try:
            result = sync_user_watchdog(install=True)
        except OSError as exc:
            warn(f"Could not install the watchdog script: {exc}")
        else:
            if result == "skipped":
                warn("Bundled watchdog script not found — reinstall sshfs-mountctl")
            else:
                ok(f"{WATCHDOG_DST} ({result})")

    # Mount root
    mount_root_path = Path(mount_root)
    if not mount_root_path.exists():
        info(f"Creating {mount_root} (requires sudo)…")
        user = os.environ.get("USER", Path.home().name)
        r1 = subprocess.run(["sudo", "mkdir", "-p", mount_root])
        r2 = subprocess.run(["sudo", "chown", user, mount_root])
        if r1.returncode == 0 and r2.returncode == 0:
            ok(f"{mount_root} created")
        else:
            warn(f"Could not create {mount_root} — run manually: "
                 f"sudo mkdir -p {mount_root} && sudo chown $USER {mount_root}")
    else:
        ok(f"{mount_root} already exists")

    # Reload systemd
    reload_user_daemon()
    ok("systemd user daemon reloaded")

    print()
    print("Setup complete. Launch with:  sshfs-mountctl")
    print()


def _cmd_enable(name: str) -> None:
    from .system import conf_for, enable_mount_by_name, list_mount_names
    if name not in list_mount_names():
        print(f"error: no mount named '{name}'", file=sys.stderr)
        sys.exit(1)
    enable_mount_by_name(name)
    print(f"enabled {name}")


def _cmd_disable(name: str) -> None:
    from .system import disable_mount_by_name, list_mount_names
    if name not in list_mount_names():
        print(f"error: no mount named '{name}'", file=sys.stderr)
        sys.exit(1)
    disable_mount_by_name(name)
    print(f"disabled {name}")


def _cmd_list_groups() -> None:
    from .system import list_groups
    groups = list_groups()
    if not groups:
        print("no groups configured")
        return
    for g in groups:
        print(g)


def _cmd_list_group(group: str) -> None:
    from .system import get_mount_status, list_groups, list_mounts_by_group, parse_conf, conf_for
    if group not in list_groups():
        print(f"error: no group named '{group}'", file=sys.stderr)
        sys.exit(1)
    names = list_mounts_by_group(group)
    if not names:
        print(f"no mounts in group '{group}'")
        return
    col = max(len(n) for n in names)
    for name in names:
        st = get_mount_status(name)
        try:
            cfg = parse_conf(conf_for(name))
            remote = cfg.remote
        except Exception:
            remote = "?"
        enabled = "enabled " if st.enabled else "disabled"
        service = st.service_state if st.service_state else "inactive"
        mounted = "mounted  " if st.mounted else "-        "
        print(f"{name:<{col}}  {enabled}  {service:<8}  {mounted}  {remote}")


def _cmd_enable_group(group: str) -> None:
    from .system import enable_group, list_groups
    if group not in list_groups():
        print(f"error: no group named '{group}'", file=sys.stderr)
        sys.exit(1)
    names = enable_group(group)
    for name in names:
        print(f"enabled {name}")


def _cmd_disable_group(group: str) -> None:
    from .system import disable_group, list_groups
    if group not in list_groups():
        print(f"error: no group named '{group}'", file=sys.stderr)
        sys.exit(1)
    names = disable_group(group)
    for name in names:
        print(f"disabled {name}")


def _cmd_list() -> None:
    from .system import get_mount_status, list_mount_names, parse_conf, conf_for
    names = list_mount_names()
    if not names:
        print("no mounts configured")
        return
    col = max(len(n) for n in names)
    for name in names:
        st = get_mount_status(name)
        try:
            cfg = parse_conf(conf_for(name))
            remote = cfg.remote
            group = cfg.group or "-"
        except Exception:
            remote = "?"
            group = "-"
        enabled = "enabled " if st.enabled else "disabled"
        service = st.service_state if st.service_state else "inactive"
        mounted = "mounted  " if st.mounted else "-        "
        print(f"{name:<{col}}  {enabled}  {service:<8}  {mounted}  {group:<12}  {remote}")


def _cmd_status(name: str) -> None:
    from .system import get_mount_status, list_mount_names, parse_conf, conf_for
    if name not in list_mount_names():
        print(f"error: no mount named '{name}'", file=sys.stderr)
        sys.exit(1)
    st = get_mount_status(name)
    try:
        cfg = parse_conf(conf_for(name))
        remote = cfg.remote
        mountpoint = cfg.mountpoint
        group = cfg.group or "-"
    except Exception:
        remote = "?"
        mountpoint = "?"
        group = "-"
    print(f"name:       {name}")
    print(f"remote:     {remote}")
    print(f"mountpoint: {mountpoint}")
    print(f"group:      {group}")
    print(f"enabled:    {'yes' if st.enabled else 'no'}")
    print(f"service:    {st.service_state or 'inactive'}")
    print(f"mounted:    {'yes' if st.mounted else 'no'}")


if __name__ == "__main__":
    main()
