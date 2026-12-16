// Copyright (c) 2026 Tencent Inc.
// SPDX-License-Identifier: Apache-2.0

//! Guest PID 1: mount the second pmem or virtio disk and exec cube-agent.
//!
//! Open-source guest-init intentionally does **not** perform SysCtrl
//! snapshot handshake (write SYS_START / poll SYS_RESTORE). Product
//! templates use APP snapshot on a running VM; cold boot never needs it.
//! Agent still signals VsockServerReady via SysCtrl after exec.

use anyhow::{anyhow, Result};
use nix::mount::{mount, MsFlags};
use nix::unistd;
use std::ffi::CString;
use std::fs;
use std::path::Path;
use std::process;
use std::time::Instant;

mod init_env;

use crate::init_env::init;

const PMEM_DEV: &str = "/dev/pmem1";
const PMEM_MP: &str = "/run/support/";
const CUBE_AGENT: &str = "/run/support/cube-agent";

fn main() {
    let start = Instant::now();
    println!("init start at:{}", start.elapsed().as_millis());

    if process::id() != 1 {
        panic!("cube init must be started as pid 1");
    }

    if let Err(e) = init(start) {
        panic!("{}", e);
    }

    if let Err(e) = mount_agent() {
        panic!("{}", e);
    }
    println!("mount agent finish at:{}", start.elapsed().as_millis());
    start_agent();
}

fn agent_mount(cmdline: &str) -> (&str, Option<&'static str>) {
    if let Some(device) = cmdline
        .split_ascii_whitespace()
        .rev()
        .find_map(|arg| arg.strip_prefix("cube.agent_dev="))
    {
        return (device, device.starts_with("/dev/pmem").then_some("dax"));
    }
    match cmdline
        .split_ascii_whitespace()
        .rev()
        .find_map(|arg| arg.strip_prefix("root="))
    {
        Some("/dev/vda") => ("/dev/vdb", None),
        _ => (PMEM_DEV, Some("dax")),
    }
}

fn mount_agent() -> Result<()> {
    let cmdline = fs::read_to_string("/proc/cmdline")?;
    let (device, options) = agent_mount(&cmdline);
    let source = Path::new(device);
    if source.parent() != Some(Path::new("/dev")) || source.file_name().is_none() {
        return Err(anyhow!("invalid agent device: {device}"));
    }
    let target = Path::new(PMEM_MP);
    let m_type = Some("ext4");
    let flags = MsFlags::MS_RDONLY;

    fs::create_dir_all(target).map_err(|e| anyhow!("mkdir {} failed:{}", PMEM_MP, e))?;

    mount(Some(source), target, m_type, flags, options)
        .map_err(|e| anyhow!("mount {} failed:{}", device, e))?;

    Ok(())
}

fn start_agent() -> ! {
    let args: Vec<CString> = Vec::new();
    let cmd = CString::new(CUBE_AGENT).expect("new cmd failed");
    let err = unistd::execvp(cmd.as_c_str(), &args).unwrap_err();
    panic!("exec agent failed:{}", err);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn agent_disk_matches_root() {
        assert_eq!(
            agent_mount("cube.agent_dev=/dev/vdc root=/dev/vda1"),
            ("/dev/vdc", None)
        );
        assert_eq!(
            agent_mount("root=/dev/vda cube.agent_dev=/dev/pmem2"),
            ("/dev/pmem2", Some("dax"))
        );
        assert_eq!(agent_mount("root=/dev/vda ro"), ("/dev/vdb", None));
        for cmdline in [
            "",
            "root=/dev/pmem0",
            "root=/dev/vda1",
            "root=/dev/vda root=/dev/pmem0",
        ] {
            assert_eq!(agent_mount(cmdline), (PMEM_DEV, Some("dax")));
        }
    }

    #[test]
    fn agent_exec_path_constant() {
        assert_eq!(CUBE_AGENT, "/run/support/cube-agent");
        assert_eq!(PMEM_DEV, "/dev/pmem1");
        assert_eq!(PMEM_MP, "/run/support/");
    }
}
