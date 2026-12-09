use std::env;
use std::fs;
use std::process;

use nes_rt::Nes;

fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn frame_hash(frame: &[u16]) -> u64 {
    let mut buf = Vec::with_capacity(frame.len() * 2);
    for &px in frame {
        buf.extend_from_slice(&px.to_le_bytes());
    }
    fnv1a64(&buf)
}

fn audio_hash(samples: &[i16]) -> u64 {
    let mut buf = Vec::with_capacity(samples.len() * 2);
    for &s in samples {
        buf.extend_from_slice(&s.to_le_bytes());
    }
    fnv1a64(&buf)
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 2 {
        eprintln!("usage: nesctl <info|run> <rom.nes> [--frames N] [--output out.json]");
        process::exit(2);
    }
    let cmd = args[0].as_str();
    let rom_path = &args[1];
    let mut frames: usize = 60;
    let mut out_path: Option<String> = None;

    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--frames" => {
                i += 1;
                frames = args.get(i).and_then(|s| s.parse().ok()).unwrap_or(60);
            }
            "--output" => {
                i += 1;
                out_path = args.get(i).cloned();
            }
            other => {
                eprintln!("unknown argument: {other}");
                process::exit(2);
            }
        }
        i += 1;
    }

    let rom = fs::read(rom_path).unwrap_or_else(|e| {
        eprintln!("failed to read {rom_path}: {e}");
        process::exit(1);
    });
    let mut nes = Nes::new(&rom).unwrap_or_else(|| {
        eprintln!("unsupported or invalid iNES image: {rom_path}");
        process::exit(1);
    });

    match cmd {
        "info" => {
            println!(
                "{{\"rom_bytes\":{},\"initial_pc\":{},\"initial_cycles\":{}}}",
                rom.len(),
                nes.cpu.pc,
                nes.bus.cycles
            );
        }
        "run" => {
            let mut total_samples: usize = 0;
            let mut all_audio: Vec<i16> = Vec::new();
            for _ in 0..frames {
                nes.run_frame();
                total_samples += nes.audio().len();
                all_audio.extend_from_slice(nes.audio());
                nes.audio().clear();
            }
            let json = format!(
                "{{\"frames\":{},\"cycles\":{},\"audio_samples\":{},\"frame_hash\":\"{:016x}\",\"audio_hash\":\"{:016x}\"}}\n",
                frames,
                nes.bus.cycles,
                total_samples,
                frame_hash(nes.frame()),
                audio_hash(&all_audio)
            );
            if let Some(p) = out_path {
                fs::write(p, &json).expect("write output json");
            } else {
                print!("{json}");
            }
        }
        other => {
            eprintln!("unknown subcommand: {other}");
            process::exit(2);
        }
    }
}
