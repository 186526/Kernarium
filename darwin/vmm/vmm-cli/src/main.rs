// SPDX-License-Identifier: GPL-2.0-or-later
//! The standalone HVF monitor process.
//!
//! The process turns one command line into a [`MachineConfig`], creates the
//! machine and runs it until the guest ends. It is the tool a person runs to
//! boot a guest by hand, so it reports command-line mistakes on standard error
//! and exits 2, a failure to create or run the machine on standard error and
//! exits 1, and an ordinary end of the guest without output and exits 0.

#![forbid(unsafe_code)]

use std::fmt;
use std::path::PathBuf;
use std::process::ExitCode;
use std::str::FromStr;
use std::time::Duration;

use vmm::{BlockImage, Machine, MachineConfig, RunEnd};

/// What standard error names when the command line is wrong.
const USAGE: &str = "usage: hvf-vmm --kernel <path> [--ram-mib <mib>] [--vcpus <count>] \
                     [--fdt <path>] [--device-socket <path>]... \
                     [--block-image <name>=<path>[:ro]]... [--stop-timeout-ms <millis>]";

/// The number of bytes in a MiB.
const MIB: u64 = 1024 * 1024;

/// The suffix a `--block-image` value carries when the guest may not write it.
const READ_ONLY_SUFFIX: &str = ":ro";

fn main() -> ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let config = match parse_arguments(&arguments) {
        Ok(config) => config,
        Err(error) => {
            eprintln!("hvf-vmm: {error}");
            eprintln!("{USAGE}");
            return ExitCode::from(2);
        }
    };
    let mut machine = match Machine::create(config) {
        Ok(machine) => machine,
        Err(error) => {
            eprintln!("hvf-vmm: cannot create the monitor: {error}");
            return ExitCode::from(1);
        }
    };
    match machine.run() {
        Ok(RunEnd::PowerOff | RunEnd::Restart | RunEnd::Stopped) => ExitCode::SUCCESS,
        Ok(RunEnd::Failed) => {
            eprintln!("hvf-vmm: the guest ended without reporting a reason");
            ExitCode::from(1)
        }
        Err(error) => {
            eprintln!("hvf-vmm: the run failed: {error}");
            ExitCode::from(1)
        }
    }
}

/// Turns a command line, without the program name, into a machine
/// configuration.
fn parse_arguments(arguments: &[String]) -> Result<MachineConfig, ArgumentError> {
    let mut config = MachineConfig::default();
    let mut kernel_path = None;
    let mut index = 0;
    while index < arguments.len() {
        match arguments[index].as_str() {
            "--ram-mib" => {
                let text = next_value(arguments, &mut index, "--ram-mib")?;
                let mib: u64 = number("--ram-mib", text)?;
                config.guest_ram_bytes =
                    mib.checked_mul(MIB)
                        .ok_or_else(|| ArgumentError::OutOfRange {
                            name: "--ram-mib",
                            value: text.to_owned(),
                        })?;
            }
            "--vcpus" => {
                config.vcpu_count =
                    number("--vcpus", next_value(arguments, &mut index, "--vcpus")?)?;
            }
            "--kernel" => {
                kernel_path = Some(PathBuf::from(next_value(
                    arguments, &mut index, "--kernel",
                )?));
            }
            "--fdt" => {
                config.fdt_path = Some(PathBuf::from(next_value(arguments, &mut index, "--fdt")?));
            }
            "--device-socket" => {
                let path = next_value(arguments, &mut index, "--device-socket")?;
                config.device_sockets.push(PathBuf::from(path));
            }
            "--block-image" => {
                let text = next_value(arguments, &mut index, "--block-image")?;
                config.block_images.push(block_image(text)?);
            }
            "--stop-timeout-ms" => {
                let text = next_value(arguments, &mut index, "--stop-timeout-ms")?;
                config.stop_timeout = Duration::from_millis(number("--stop-timeout-ms", text)?);
            }
            unknown => return Err(ArgumentError::Unknown(unknown.to_owned())),
        }
        index += 1;
    }
    config.kernel_path = kernel_path.ok_or(ArgumentError::MissingRequired { name: "--kernel" })?;
    Ok(config)
}

/// Takes the value that follows a flag.
fn next_value<'a>(
    arguments: &'a [String],
    index: &mut usize,
    name: &'static str,
) -> Result<&'a str, ArgumentError> {
    *index += 1;
    arguments
        .get(*index)
        .map(String::as_str)
        .ok_or(ArgumentError::MissingValue { name })
}

/// Reads a flag's value as a number.
fn number<T: FromStr>(name: &'static str, text: &str) -> Result<T, ArgumentError> {
    text.parse().map_err(|_| ArgumentError::NotANumber {
        name,
        value: text.to_owned(),
    })
}

/// Splits a `name=path` block image, with an optional `:ro` suffix that makes
/// the guest read the image and refuse to write it.
fn block_image(text: &str) -> Result<BlockImage, ArgumentError> {
    let (name, path) = text
        .split_once('=')
        .ok_or_else(|| ArgumentError::MalformedBlockImage(text.to_owned()))?;
    let (path, read_only) = match path.strip_suffix(READ_ONLY_SUFFIX) {
        Some(path) => (path, true),
        None => (path, false),
    };
    if name.is_empty() || path.is_empty() {
        return Err(ArgumentError::MalformedBlockImage(text.to_owned()));
    }
    Ok(BlockImage {
        name: name.to_owned(),
        path: PathBuf::from(path),
        read_only,
    })
}

/// A command line the monitor cannot accept.
#[derive(Clone, Debug, Eq, PartialEq)]
enum ArgumentError {
    /// A flag is the last argument, so it carries no value.
    MissingValue {
        /// The flag that needs one.
        name: &'static str,
    },
    /// A required flag is absent.
    MissingRequired {
        /// The flag that is required.
        name: &'static str,
    },
    /// A flag this process does not take.
    Unknown(String),
    /// A flag's value is not a number.
    NotANumber {
        /// The flag that was reading it.
        name: &'static str,
        /// The value it read.
        value: String,
    },
    /// A flag's number does not fit where it is stored.
    OutOfRange {
        /// The flag that was reading it.
        name: &'static str,
        /// The value it read.
        value: String,
    },
    /// A block image is not written `name=path`.
    MalformedBlockImage(String),
}

impl fmt::Display for ArgumentError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ArgumentError::MissingValue { name } => write!(formatter, "{name} needs a value"),
            ArgumentError::MissingRequired { name } => write!(formatter, "{name} is required"),
            ArgumentError::Unknown(text) => write!(formatter, "unknown argument {text}"),
            ArgumentError::NotANumber { name, value } => {
                write!(formatter, "{name} expects a number, not {value}")
            }
            ArgumentError::OutOfRange { name, value } => {
                write!(formatter, "{name} is out of range: {value}")
            }
            ArgumentError::MalformedBlockImage(text) => {
                write!(formatter, "a block image is written name=path, not {text}")
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn arguments(items: &[&str]) -> Vec<String> {
        items.iter().map(|item| (*item).to_owned()).collect()
    }

    #[test]
    fn a_kernel_alone_uses_the_defaults() {
        let config = parse_arguments(&arguments(&["--kernel", "/img/linux"])).expect("valid line");
        assert_eq!(config.kernel_path, PathBuf::from("/img/linux"));
        assert_eq!(config.guest_ram_bytes, 2048 * MIB);
        assert_eq!(config.vcpu_count, 1);
        assert_eq!(config.fdt_path, None);
        assert!(config.device_sockets.is_empty());
        assert!(config.block_images.is_empty());
        assert_eq!(config.stop_timeout, Duration::from_millis(5000));
    }

    #[test]
    fn every_flag_is_read_and_the_repeated_ones_keep_their_order() {
        let config = parse_arguments(&arguments(&[
            "--kernel",
            "/img/linux",
            "--ram-mib",
            "512",
            "--vcpus",
            "4",
            "--fdt",
            "/img/guest.dtb",
            "--device-socket",
            "/tmp/gpu.sock",
            "--device-socket",
            "/tmp/input.sock",
            "--block-image",
            "root=/img/rootfs.ext4",
            "--block-image",
            "data=/img/data.ext4",
            "--stop-timeout-ms",
            "250",
        ]))
        .expect("valid line");
        assert_eq!(config.guest_ram_bytes, 512 * MIB);
        assert_eq!(config.vcpu_count, 4);
        assert_eq!(config.fdt_path, Some(PathBuf::from("/img/guest.dtb")));
        assert_eq!(
            config.device_sockets,
            vec![
                PathBuf::from("/tmp/gpu.sock"),
                PathBuf::from("/tmp/input.sock")
            ]
        );
        assert_eq!(
            config.block_images,
            vec![
                BlockImage {
                    name: "root".to_owned(),
                    path: PathBuf::from("/img/rootfs.ext4"),
                    read_only: false,
                },
                BlockImage {
                    name: "data".to_owned(),
                    path: PathBuf::from("/img/data.ext4"),
                    read_only: false,
                },
            ]
        );
        assert_eq!(config.stop_timeout, Duration::from_millis(250));
    }

    #[test]
    fn a_line_without_a_kernel_is_refused() {
        let error = parse_arguments(&arguments(&["--vcpus", "2"])).expect_err("no kernel");
        assert_eq!(error, ArgumentError::MissingRequired { name: "--kernel" });
    }

    #[test]
    fn an_unknown_flag_names_itself() {
        let error = parse_arguments(&arguments(&["--kernel", "/img/linux", "--nope"]))
            .expect_err("unknown flag");
        assert_eq!(error, ArgumentError::Unknown("--nope".to_owned()));
        assert_eq!(error.to_string(), "unknown argument --nope");
    }

    #[test]
    fn a_flag_at_the_end_of_the_line_has_no_value() {
        let error = parse_arguments(&arguments(&["--kernel", "/img/linux", "--fdt"]))
            .expect_err("no value");
        assert_eq!(error, ArgumentError::MissingValue { name: "--fdt" });
    }

    #[test]
    fn a_non_numeric_count_is_refused() {
        let error = parse_arguments(&arguments(&["--kernel", "/img/linux", "--vcpus", "four"]))
            .expect_err("not a number");
        assert_eq!(
            error,
            ArgumentError::NotANumber {
                name: "--vcpus",
                value: "four".to_owned(),
            }
        );
    }

    #[test]
    fn a_ram_size_that_overflows_a_byte_count_is_refused() {
        let error = parse_arguments(&arguments(&[
            "--kernel",
            "/img/linux",
            "--ram-mib",
            "18446744073709551615",
        ]))
        .expect_err("out of range");
        assert_eq!(
            error,
            ArgumentError::OutOfRange {
                name: "--ram-mib",
                value: "18446744073709551615".to_owned(),
            }
        );
    }

    #[test]
    fn a_block_image_without_a_name_or_a_path_is_refused() {
        for text in ["rootfs.ext4", "=/img/rootfs.ext4", "root="] {
            let error = parse_arguments(&arguments(&[
                "--kernel",
                "/img/linux",
                "--block-image",
                text,
            ]))
            .expect_err("malformed block image");
            assert_eq!(error, ArgumentError::MalformedBlockImage(text.to_owned()));
        }
    }

    #[test]
    fn a_block_image_split_at_its_first_equals_keeps_the_rest_in_the_path() {
        let image = block_image("root=/img/with=equals.ext4").expect("valid image");
        assert_eq!(image.name, "root");
        assert_eq!(image.path, PathBuf::from("/img/with=equals.ext4"));
        assert!(
            !image.read_only,
            "an image without the suffix stays writable"
        );
    }

    #[test]
    fn a_read_only_suffix_makes_the_image_read_only_and_leaves_the_path_alone() {
        let image = block_image("root=/img/rootfs.ext4:ro").expect("valid image");
        assert_eq!(image.name, "root");
        assert_eq!(image.path, PathBuf::from("/img/rootfs.ext4"));
        assert!(image.read_only);
    }

    #[test]
    fn a_suffix_without_a_path_after_it_is_refused() {
        let text = "root=:ro";
        let error = parse_arguments(&arguments(&[
            "--kernel",
            "/img/linux",
            "--block-image",
            text,
        ]))
        .expect_err("a read-only image with no path");
        assert_eq!(error, ArgumentError::MalformedBlockImage(text.to_owned()));
    }
}
