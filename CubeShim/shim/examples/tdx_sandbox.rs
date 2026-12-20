// Copyright (c) 2026 Tencent Inc.
// SPDX-License-Identifier: Apache-2.0
//

use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use containerd_shim_cube_rs::common::utils::VM_PATH;
use containerd_shim_cube_rs::container::container_mgr::ContainerInfo;
use containerd_shim_cube_rs::container::exec::Tty;
use containerd_shim_cube_rs::log::Log;
use containerd_shim_cube_rs::sandbox::config;
use containerd_shim_cube_rs::sandbox::pmem;
use containerd_shim_cube_rs::sandbox::sb::SandBox;
use containerd_shim_cube_rs::telemetry::Trace;
use nix::sys::stat::Mode;
use tokio::io::AsyncReadExt;
use tokio::sync::{mpsc::channel, Semaphore};

struct Args {
    mode: String, // "tdx" or "legacy"
    cpus: u32,
    mem_mib: u32,
    firmware: String,
    kernel: String,
    os_image: String,
    agent_image: String,
    rootfs: String,
    cmd: String,
    hold: bool,
    bench: bool,
    concurrency: usize,
    total: usize,
    output: Option<String>,
    timeout_s: u64,
}

fn parse_args() -> Args {
    let mut args = Args {
        mode: std::env::var("TDX_MODE").unwrap_or_else(|_| "tdx".to_string()),
        cpus: std::env::var("TDX_CPUS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(2),
        mem_mib: std::env::var("TDX_MEM_MIB")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(1024),
        firmware: std::env::var("TDX_FIRMWARE").unwrap_or_default(),
        kernel: std::env::var("TDX_KERNEL").unwrap_or_default(),
        os_image: std::env::var("TDX_OS").unwrap_or_default(),
        agent_image: std::env::var("TDX_AGENT").unwrap_or_default(),
        rootfs: std::env::var("TDX_ROOTFS").unwrap_or_default(),
        cmd: std::env::var("TDX_CMD")
            .unwrap_or_else(|_| "uname -a && cat /proc/uptime".to_string()),
        hold: false,
        bench: false,
        concurrency: 1,
        total: 1,
        output: None,
        timeout_s: 60,
    };

    let argv: Vec<String> = std::env::args().collect();
    let mut i = 1;
    while i < argv.len() {
        match argv[i].as_str() {
            "--mode" => {
                i += 1;
                args.mode = argv[i].clone();
            }
            "--cpus" => {
                i += 1;
                args.cpus = argv[i].parse().expect("invalid --cpus");
            }
            "--mem-mib" => {
                i += 1;
                args.mem_mib = argv[i].parse().expect("invalid --mem-mib");
            }
            "--firmware" => {
                i += 1;
                args.firmware = argv[i].clone();
            }
            "--kernel" => {
                i += 1;
                args.kernel = argv[i].clone();
            }
            "--os" => {
                i += 1;
                args.os_image = argv[i].clone();
            }
            "--agent" => {
                i += 1;
                args.agent_image = argv[i].clone();
            }
            "--rootfs" => {
                i += 1;
                args.rootfs = argv[i].clone();
            }
            "--cmd" => {
                i += 1;
                args.cmd = argv[i].clone();
            }
            "--hold" => args.hold = true,
            "--bench" => args.bench = true,
            "-c" | "--concurrency" => {
                i += 1;
                args.concurrency = argv[i].parse().expect("invalid --concurrency");
            }
            "-n" | "--total" => {
                i += 1;
                args.total = argv[i].parse().expect("invalid --total");
            }
            "-o" | "--output" => {
                i += 1;
                args.output = Some(argv[i].clone());
            }
            "--timeout" => {
                i += 1;
                args.timeout_s = argv[i].parse().expect("invalid --timeout");
            }
            "-h" | "--help" => {
                println!(
                    "Usage: tdx_sandbox [OPTIONS]\n\
                     Options:\n\
                       --mode <tdx|legacy>     Boot mode (default: tdx)\n\
                       --cpus <N>              vCPUs (default: 2)\n\
                       --mem-mib <MiB>         Memory in MiB (default: 1024)\n\
                       --firmware <PATH>       TDX firmware (td-shim.bin)\n\
                       --kernel <PATH>         Guest vmlinux\n\
                       --os <PATH>             Guest OS image (cube-guest-image-cpu.img)\n\
                       --agent <PATH>          Guest agent image (cube-agent.ext4)\n\
                       --rootfs <PATH>         Container ext4 rootfs\n\
                       --cmd <SHELL_CMD>       Command to exec inside container\n\
                       --hold                  Keep sandbox running until SIGINT/SIGTERM\n\
                       --bench                 Run cold-boot benchmark and emit cube-bench JSON\n\
                       -c, --concurrency <N>   Benchmark concurrency (default: 1)\n\
                       -n, --total <N>         Benchmark total iterations (default: 1)\n\
                       -o, --output <PATH>     Write cube-bench JSON report to PATH\n\
                       --timeout <SEC>         Per-sandbox timeout in seconds (default: 60)"
                );
                std::process::exit(0);
            }
            other => {
                eprintln!("Unknown argument: {other}");
                std::process::exit(2);
            }
        }
        i += 1;
    }

    args
}

fn canon(path: &str, name: &str) -> String {
    assert!(!path.is_empty(), "missing {name}");
    std::fs::canonicalize(path)
        .unwrap_or_else(|e| panic!("canonicalize {name} ({path}): {e}"))
        .to_str()
        .unwrap()
        .to_owned()
}

struct RunOutcome {
    create_ms: f64,
    create_sandbox_ms: f64,
    create_container_ms: f64,
    start_container_ms: f64,
    exec_ms: f64,
    stdout: String,
    exit_code: u32,
}

async fn run_one_sandbox(args: &Args, seq: usize) -> Result<RunOutcome, String> {
    let is_tdx = match args.mode.as_str() {
        "tdx" => true,
        "legacy" => false,
        other => return Err(format!("invalid mode: {other}")),
    };

    let id = format!(
        "tdxsb{}{:06}{:04}",
        if is_tdx { "t" } else { "l" },
        std::process::id() % 1_000_000,
        seq % 10_000
    );
    let cid = format!("{id}app");
    let vm_dir = std::path::Path::new(VM_PATH).join(&id);

    let rootfs = serde_json::json!([{
        "file": canon(&args.rootfs, "rootfs"),
        "fs_type": "ext4",
        "source_dir": "/",
        "discard_writes": true,
        "id": "pmem-cubebox-image-0"
    }]);

    let mut annos = HashMap::from([
        (
            config::ANNO_VM_RES.into(),
            format!(r#"{{"cpu":{},"memory":{}}}"#, args.cpus, args.mem_mib),
        ),
        (config::ANNO_VM_KERNEL.into(), canon(&args.kernel, "kernel")),
        (
            config::ANNO_VM_OS_IMAGE.into(),
            canon(&args.os_image, "os_image"),
        ),
        (
            config::ANNO_VM_AGENT.into(),
            canon(&args.agent_image, "agent_image"),
        ),
        (pmem::ANNO_PMEM.into(), rootfs.to_string()),
    ]);
    if is_tdx {
        annos.insert(config::ANNO_VM_TDX.into(), "true".into());
        annos.insert(
            config::ANNO_VM_FIRMWARE.into(),
            canon(&args.firmware, "firmware"),
        );
    } else {
        annos.insert(config::ANNO_VM_TDX.into(), "false".into());
    }

    let mut spec = oci_spec::runtime::Spec::default();
    spec.set_annotations(Some(annos));
    let process = spec.process_mut().as_mut().unwrap();
    process.set_terminal(Some(false));
    process.set_args(Some(vec!["/bin/sleep".into(), "3600".into()]));

    let trace = Trace::extract(&HashMap::new(), &id);
    let (tx, _events) = channel(128);
    let mut sb = SandBox::new(id.clone(), Log::default(), false, tx);

    let t_total = Instant::now();
    sb.init(spec.clone()).map_err(|e| format!("sb.init: {e}"))?;
    spec.root_mut()
        .as_mut()
        .unwrap()
        .set_path("/run/cube-containers/sandbox/pmem-cube/pmem2".into());

    let hold = args.hold && !args.bench;
    let cmd = args.cmd.clone();
    let timeout_dur = Duration::from_secs(args.timeout_s);

    let res = tokio::time::timeout(timeout_dur, async {
        let t1 = Instant::now();
        sb.create_sandbox(&trace).await?;
        let create_sandbox_ms = t1.elapsed().as_secs_f64() * 1000.0;

        let t2 = Instant::now();
        let info = ContainerInfo {
            id: cid.clone(),
            ..Default::default()
        };
        sb.create_container(cid.clone(), spec.clone(), info, &trace)
            .await?;
        let create_container_ms = t2.elapsed().as_secs_f64() * 1000.0;

        let t3 = Instant::now();
        sb.start_container(&cid, &trace)
            .await
            .map_err(|e| e.to_string())?;
        let start_container_ms = t3.elapsed().as_secs_f64() * 1000.0;
        let create_ms = t_total.elapsed().as_secs_f64() * 1000.0;

        let mut exec_ms = 0.0;
        let mut stdout_str = String::new();
        let mut exit_code = 0u32;

        if !cmd.is_empty() {
            let t4 = Instant::now();
            let exec_id = format!("{cid}exec");
            let output = vm_dir.join("stdout");
            nix::unistd::mkfifo(&output, Mode::S_IRUSR | Mode::S_IWUSR)
                .map_err(|e| format!("mkfifo: {e}"))?;
            let mut reader = tokio::net::unix::pipe::OpenOptions::new()
                .open_receiver(&output)
                .map_err(|e| format!("open_receiver: {e}"))?;
            let tty = Tty {
                stdout: output.to_str().unwrap().to_owned(),
                ..Default::default()
            };
            let mut command = oci_spec::runtime::Process::default();
            command.set_args(Some(vec!["/bin/sh".into(), "-c".into(), cmd.clone()]));
            sb.exec_container(&cid, &exec_id, tty, command)
                .await
                .map_err(|e| e.to_string())?;
            sb.start_exec(&cid, &exec_id)
                .await
                .map_err(|e| e.to_string())?;
            let (status, _) = sb
                .wait_container(&cid, &exec_id)
                .await
                .map_err(|e| e.to_string())?;
            exec_ms = t4.elapsed().as_secs_f64() * 1000.0;
            sb.delete_exec(&cid, &exec_id)
                .await
                .map_err(|e| e.to_string())?;
            let mut buf = Vec::new();
            match tokio::time::timeout(Duration::from_millis(100), reader.read_to_end(&mut buf))
                .await
            {
                Ok(Ok(_)) | Err(_) => {}
                Ok(Err(e)) => return Err(format!("read stdout: {e}")),
            }
            stdout_str = String::from_utf8_lossy(&buf).trim().to_string();
            exit_code = status;
        }

        if hold {
            eprintln!("TDX sandbox {id} is running. Press Ctrl+C to stop and destroy.");
            let _ = tokio::signal::ctrl_c().await;
        }

        if !cmd.is_empty() {
            let _ = sb.kill_container(&cid, &String::new(), 9).await;
            let _ = sb.wait_container(&cid, "").await;
            let _ = sb.delete_container(&cid).await;
        }

        Ok::<_, String>(RunOutcome {
            create_ms,
            create_sandbox_ms,
            create_container_ms,
            start_container_ms,
            exec_ms,
            stdout: stdout_str,
            exit_code,
        })
    })
    .await;

    let _ = tokio::time::timeout(Duration::from_secs(5), sb.destroy_sandbox()).await;
    sb.deinit(spec);

    match res {
        Ok(inner) => inner,
        Err(_) => Err(format!("sandbox {id} timed out after {}s", args.timeout_s)),
    }
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((p * (sorted.len() as f64 - 1.0)).round() as usize).min(sorted.len() - 1);
    sorted[idx]
}

#[tokio::main(flavor = "multi_thread", worker_threads = 8)]
async fn main() {
    // cube-hypervisor's ConsoleOutputMode::Tty restores terminal attributes on
    // shutdown; ignore SIGTTOU/SIGTTIN so non-interactive/piped runs do not stop.
    unsafe {
        libc::signal(libc::SIGTTOU, libc::SIG_IGN);
        libc::signal(libc::SIGTTIN, libc::SIG_IGN);
    }
    let args = Arc::new(parse_args());

    if !args.bench {
        match run_one_sandbox(&args, 0).await {
            Ok(out) => {
                println!(
                    "TDX_SANDBOX_OK mode={} cpus={} mem_mib={} create_ms={:.2} create_sandbox_ms={:.2} create_container_ms={:.2} start_container_ms={:.2} exec_ms={:.2} exit_code={}",
                    args.mode,
                    args.cpus,
                    args.mem_mib,
                    out.create_ms,
                    out.create_sandbox_ms,
                    out.create_container_ms,
                    out.start_container_ms,
                    out.exec_ms,
                    out.exit_code
                );
                if !out.stdout.is_empty() {
                    println!("--- guest stdout ---\n{}", out.stdout);
                }
                if out.exit_code != 0 {
                    std::process::exit(out.exit_code as i32);
                }
                std::process::exit(0);
            }
            Err(e) => {
                eprintln!("TDX_SANDBOX_ERROR: {e}");
                std::process::exit(1);
            }
        }
    }

    let sem = Arc::new(Semaphore::new(args.concurrency.max(1)));
    let next_seq = Arc::new(AtomicUsize::new(0));
    let mut handles = Vec::with_capacity(args.total);
    let exe = std::env::current_exe().expect("current_exe");
    let wall_start = Instant::now();

    for _ in 0..args.total {
        let sem = sem.clone();
        let args = args.clone();
        let next_seq = next_seq.clone();
        let exe = exe.clone();
        handles.push(tokio::spawn(async move {
            let _permit = sem.acquire_owned().await.unwrap();
            let _seq = next_seq.fetch_add(1, Ordering::Relaxed);
            let mut cmd = tokio::process::Command::new(&exe);
            cmd.arg("--mode")
                .arg(&args.mode)
                .arg("--cpus")
                .arg(args.cpus.to_string())
                .arg("--mem-mib")
                .arg(args.mem_mib.to_string())
                .arg("--firmware")
                .arg(&args.firmware)
                .arg("--kernel")
                .arg(&args.kernel)
                .arg("--os")
                .arg(&args.os_image)
                .arg("--agent")
                .arg(&args.agent_image)
                .arg("--rootfs")
                .arg(&args.rootfs)
                .arg("--cmd")
                .arg(&args.cmd)
                .arg("--timeout")
                .arg(args.timeout_s.to_string());
            let out = cmd
                .output()
                .await
                .map_err(|e| format!("spawn child: {e}"))?;
            let stdout = String::from_utf8_lossy(&out.stdout);
            if !out.status.success() {
                let stderr = String::from_utf8_lossy(&out.stderr);
                return Err(format!(
                    "child exited {}: {}",
                    out.status,
                    stderr.lines().last().unwrap_or("")
                ));
            }
            for tok in stdout.split_whitespace() {
                if let Some(v) = tok.strip_prefix("create_ms=") {
                    if let Ok(ms) = v.parse::<f64>() {
                        return Ok(ms);
                    }
                }
            }
            Err(format!("missing create_ms in child output"))
        }));
    }

    let mut latencies = Vec::new();
    let mut errors = Vec::new();
    for h in handles {
        match h.await {
            Ok(Ok(ms)) => latencies.push(ms),
            Ok(Err(e)) => errors.push(e),
            Err(e) => errors.push(format!("join error: {e}")),
        }
    }
    let total_time_s = wall_start.elapsed().as_secs_f64();
    let successful = latencies.len();
    let failed = errors.len();
    latencies.sort_by(|a, b| a.partial_cmp(b).unwrap());

    let avg = if successful > 0 {
        latencies.iter().sum::<f64>() / successful as f64
    } else {
        0.0
    };
    let min = latencies.first().copied().unwrap_or(0.0);
    let max = latencies.last().copied().unwrap_or(0.0);
    let p95 = percentile(&latencies, 0.95);
    let qps = if total_time_s > 0.0 {
        successful as f64 / total_time_s
    } else {
        0.0
    };

    let report = serde_json::json!({
        "config": {
            "concurrency": args.concurrency,
            "total": args.total,
            "mode": format!("tdx-direct-{}", args.mode),
            "cpus": args.cpus,
            "mem_mib": args.mem_mib,
        },
        "summary": {
            "successful": successful,
            "failed": failed,
            "total_time_s": total_time_s,
            "throughput_qps": qps,
        },
        "create": {
            "count": successful,
            "avg": avg,
            "min": min,
            "p95": p95,
            "max": max,
        },
    });

    if let Some(ref path) = args.output {
        std::fs::write(path, serde_json::to_string_pretty(&report).unwrap())
            .expect("write output json");
    } else {
        println!("{}", serde_json::to_string_pretty(&report).unwrap());
    }

    if failed > 0 {
        for err in errors.iter().take(5) {
            eprintln!("BENCH_ERR: {err}");
        }
        std::process::exit(1);
    }
    std::process::exit(0);
}
