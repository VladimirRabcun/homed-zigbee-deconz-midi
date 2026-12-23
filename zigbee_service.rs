use std::path::PathBuf;
use std::time::Duration;

use pulsar_zigbee::{spawn, Mode, RadioLines, ZigbeeConfig, ZigbeeEvent};
use tokio::signal::unix::{signal, SignalKind};

fn env_or(key: &str, default: &str) -> String {
    std::env::var(key).unwrap_or_else(|_| default.to_owned())
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let local = tokio::task::LocalSet::new();
    local.run_until(run()).await;
}

async fn run() {
    let role = env_or("ZIGBEE_ROLE", "pulsar-coordinator");
    let mode = match role.as_str() {
        "router" => Mode::Router,
        "off" => Mode::Off,
        _ => Mode::Coordinator,
    };
    let cfg = ZigbeeConfig {
        lines: RadioLines {
            tty: env_or("ZIGBEE_TTY", "/dev/ttyS2"),
            reset: env_or("ZIGBEE_RESET", "/sys/devices/platform/zigbee/zb-reset/value"),
            boot: env_or("ZIGBEE_BOOT", "/sys/devices/platform/zigbee/zb-boot/value"),
        },
        coordinator_image: PathBuf::from(env_or(
            "ZIGBEE_COORD_IMAGE",
            "/data/zigbee/zigbee-coordinator.ybl",
        )),
        router_image: PathBuf::from(env_or(
            "ZIGBEE_ROUTER_IMAGE",
            "/data/zigbee/zigbee-router.ybl",
        )),
        deconz_port: env_or("ZIGBEE_DECONZ_PORT", "6638")
            .parse()
            .unwrap_or(6638),
        failed_version: 0,
    };
    let (handle, mut events) = spawn(cfg, mode);
    eprintln!(
        "zigbee_service: started role={} status={}",
        role,
        handle.status()
    );
    let mut term = signal(SignalKind::terminate()).expect("sigterm handler");
    let mut int = signal(SignalKind::interrupt()).expect("sigint handler");
    loop {
        tokio::select! {
            ev = events.recv() => match ev {
                Some(ZigbeeEvent::Changed) => eprintln!(
                    "zigbee_service: {} flashing={}",
                    handle.status(),
                    handle.flashing()
                ),
                Some(ZigbeeEvent::FlashOutcome { failed_version }) => eprintln!(
                    "zigbee_service: flash failed_version={failed_version}"
                ),
                None => break,
            },
            _ = term.recv() => { eprintln!("zigbee_service: SIGTERM"); break; }
            _ = int.recv() => { eprintln!("zigbee_service: SIGINT"); break; }
        }
    }
    drop(handle);
    let _ = pulsar_core::actors::join_all(Duration::from_secs(3)).await;
}
